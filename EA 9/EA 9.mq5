//+------------------------------------------------------------------+
//|                                     EA09_Stochastic_Reversal.mq5 |
//|                                  Project 1 - Sains Manajemen     |
//+------------------------------------------------------------------+
#property copyright "Project 1 - Sains Manajemen"
#property version   "1.10"
#property strict
#property description "Stochastic Reversal EA with 50-line re-arming, MA filter, Risk sizing, Break-Even, Session Filter & Error Logging."

#include <Trade/Trade.mqh>

enum ENUM_RISK_MODE
  {
   RISK_PERCENT_EQUITY = 0,
   RISK_FIXED_MONEY    = 1
  };

input group "General Settings"
input ulong               InpMagicNumber     = 26090709;
input int                 InpDeviationPoints = 10;
input int                 InpMaxSpreadPoints = 0;
input bool                InpOnePositionOnly = true;

input group "Session Filter"
input bool                InpUseTimeFilter   = false;
input int                 InpStartHour       = 8;
input int                 InpEndHour         = 20;

input group "Stochastic Signal"
input ENUM_TIMEFRAMES     InpStochTimeframe   = PERIOD_H1;
input int                 InpKPeriod          = 5;
input int                 InpDPeriod          = 3;
input int                 InpSlowing          = 3;
input ENUM_MA_METHOD      InpStochMAMethod    = MODE_SMA;
input ENUM_STO_PRICE      InpPriceField       = STO_LOWHIGH;
input double               InpStochBuyThreshold = 20.0;
input double               InpStochSellThreshold= 80.0;
input double               InpStochMidline     = 50.0;

input group "Moving Average Filter (optional)"
input bool                InpUseMAFilter      = false;
input int                 InpMAFilterPeriod   = 50;
input ENUM_TIMEFRAMES     InpMAFilterTimeframe= PERIOD_D1;
input ENUM_MA_METHOD      InpMAFilterMethod   = MODE_SMA;
input ENUM_APPLIED_PRICE  InpMAFilterPrice    = PRICE_CLOSE;

input group "Risk Management"
input ENUM_RISK_MODE      InpRiskMode          = RISK_PERCENT_EQUITY;
input double               InpRiskPercent       = 1.0;
input double               InpRiskMoney         = 10.0;
input double               InpStopLossPercent   = 5.0;
input double               InpTakeProfitPercent = 1.0;

input group "Break-Even Protection"
input double               InpBreakEvenTriggerPercent = 0.3; // Profit % to trigger Break-Even
input double               InpBreakEvenExtraPercent   = 0.05;// Profit % locked above entry

input group "Trailing Stop"
input double               InpTrailingTriggerPercent  = 0.5;
input double               InpTrailingDistancePercent = 0.1;
input double               InpTrailingStepPercent     = 0.05;

CTrade g_trade;
int    g_stochHandle    = INVALID_HANDLE;
int    g_maFilterHandle = INVALID_HANDLE;

bool   g_buyArmed     = true;
bool   g_sellArmed    = true;
string g_buyArmedKey  = "";
string g_sellArmedKey = "";

int OnInit()
  {
   if(InpKPeriod < 1 || InpDPeriod < 1 || InpSlowing < 1)
     {
      Print("Initialization failed: Stochastic periods must be at least 1.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpStopLossPercent < 0.0 || InpTakeProfitPercent < 0.0)
     {
      Print("Initialization failed: Stop loss / Take profit cannot be negative.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpRiskMode == RISK_PERCENT_EQUITY && InpRiskPercent <= 0.0)
     {
      Print("Initialization failed: InpRiskPercent must be greater than zero.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpRiskMode == RISK_FIXED_MONEY && InpRiskMoney <= 0.0)
     {
      Print("Initialization failed: InpRiskMoney must be greater than zero.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   g_stochHandle = iStochastic(_Symbol, InpStochTimeframe, InpKPeriod, InpDPeriod, InpSlowing, InpStochMAMethod, InpPriceField);
   if(g_stochHandle == INVALID_HANDLE)
     {
      PrintFormat("Initialization failed: Unable to create Stochastic handle. Error=%d", GetLastError());
      return(INIT_FAILED);
     }

   if(InpUseMAFilter)
     {
      g_maFilterHandle = iMA(_Symbol, InpMAFilterTimeframe, InpMAFilterPeriod, 0, InpMAFilterMethod, InpMAFilterPrice);
      if(g_maFilterHandle == INVALID_HANDLE)
        {
         PrintFormat("Initialization failed: Unable to create MA Filter handle. Error=%d", GetLastError());
         return(INIT_FAILED);
        }
     }

   g_trade.SetExpertMagicNumber((long)InpMagicNumber);
   g_trade.SetDeviationInPoints(InpDeviationPoints);
   g_trade.SetTypeFillingBySymbol(_Symbol);
   g_trade.SetAsyncMode(false);

   g_buyArmedKey  = StringFormat("STO9_%I64u_%s_BuyArmed", InpMagicNumber, _Symbol);
   g_sellArmedKey = StringFormat("STO9_%I64u_%s_SellArmed", InpMagicNumber, _Symbol);

   g_buyArmed  = GlobalVariableCheck(g_buyArmedKey)  ? (GlobalVariableGet(g_buyArmedKey)  != 0.0) : true;
   g_sellArmed = GlobalVariableCheck(g_sellArmedKey) ? (GlobalVariableGet(g_sellArmedKey) != 0.0) : true;

   if(!GlobalVariableCheck(g_buyArmedKey))  GlobalVariableSet(g_buyArmedKey, g_buyArmed ? 1.0 : 0.0);
   if(!GlobalVariableCheck(g_sellArmedKey)) GlobalVariableSet(g_sellArmedKey, g_sellArmed ? 1.0 : 0.0);

   PrintFormat("Stochastic Reversal EA initialized. Symbol=%s, Magic=%I64u", _Symbol, InpMagicNumber);
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   if(g_stochHandle != INVALID_HANDLE) IndicatorRelease(g_stochHandle);
   if(g_maFilterHandle != INVALID_HANDLE) IndicatorRelease(g_maFilterHandle);

   // Cleanup Global Variables when EA is explicitly removed from chart
   if(reason == REASON_REMOVE || reason == REASON_PROGRAM)
     {
      if(GlobalVariableCheck(g_buyArmedKey))  GlobalVariableDel(g_buyArmedKey);
      if(GlobalVariableCheck(g_sellArmedKey)) GlobalVariableDel(g_sellArmedKey);
      Print("Global Variables cleaned up successfully.");
     }
  }

bool IsWithinTradingHours()
  {
   if(!InpUseTimeFilter) return(true);
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   if(InpStartHour <= InpEndHour)
      return (dt.hour >= InpStartHour && dt.hour < InpEndHour);
   else
      return (dt.hour >= InpStartHour || dt.hour < InpEndHour);
  }

void SetBuyArmed(const bool armed)
  {
   if(armed == g_buyArmed) return;
   g_buyArmed = armed;
   GlobalVariableSet(g_buyArmedKey, armed ? 1.0 : 0.0);
  }

void SetSellArmed(const bool armed)
  {
   if(armed == g_sellArmed) return;
   g_sellArmed = armed;
   GlobalVariableSet(g_sellArmedKey, armed ? 1.0 : 0.0);
  }

bool GetStochasticValues(double &kCurr, double &dCurr, double &kPrev, double &dPrev)
  {
   if(g_stochHandle == INVALID_HANDLE || BarsCalculated(g_stochHandle) < 2) return(false);

   double kBuffer[], dBuffer[];
   ArraySetAsSeries(kBuffer, true);
   ArraySetAsSeries(dBuffer, true);

   if(CopyBuffer(g_stochHandle, 0, 1, 2, kBuffer) != 2) return(false);
   if(CopyBuffer(g_stochHandle, 1, 1, 2, dBuffer) != 2) return(false);

   kCurr = kBuffer[0]; dCurr = dBuffer[0];
   kPrev = kBuffer[1]; dPrev = dBuffer[1];
   return(true);
  }

bool PassesMAFilter(const bool isBuy, const double comparePrice)
  {
   if(!InpUseMAFilter) return(true);
   if(g_maFilterHandle == INVALID_HANDLE || BarsCalculated(g_maFilterHandle) < 1) return(false);

   double buffer[];
   ArraySetAsSeries(buffer, true);
   if(CopyBuffer(g_maFilterHandle, 0, 1, 1, buffer) != 1) return(false);

   return isBuy ? (comparePrice > buffer[0]) : (comparePrice < buffer[0]);
  }

void OnTick()
  {
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick)) return;

   ManageOpenPositions(tick);

   double kCurr, dCurr, kPrev, dPrev;
   if(!GetStochasticValues(kCurr, dCurr, kPrev, dPrev)) return;

   if(kCurr > InpStochMidline) SetBuyArmed(true);
   if(kCurr < InpStochMidline) SetSellArmed(true);

   if(CanOpenNewPosition() && IsSpreadAcceptable(tick) && IsWithinTradingHours())
     {
      bool buyCross  = (kPrev <= dPrev && kCurr > dCurr);
      bool sellCross = (kPrev >= dPrev && kCurr < dCurr);

      if(g_buyArmed && buyCross && kCurr < InpStochBuyThreshold)
        {
         if(PassesMAFilter(true, tick.ask))
           {
            if(TryOpenBuy(tick)) SetBuyArmed(false);
           }
        }
      else if(g_sellArmed && sellCross && kCurr > InpStochSellThreshold)
        {
         if(PassesMAFilter(false, tick.bid))
           {
            if(TryOpenSell(tick)) SetSellArmed(false);
           }
        }
     }
  }

bool TryOpenBuy(const MqlTick &tick)
  {
   double entryPrice = tick.ask;
   double stopLoss   = CalculateStopLoss(ORDER_TYPE_BUY, entryPrice);
   double takeProfit = CalculateTakeProfit(ORDER_TYPE_BUY, entryPrice);

   if(!AreTradeLevelsValid(ORDER_TYPE_BUY, entryPrice, stopLoss, takeProfit)) return(false);

   double volume = CalculateRiskVolume(ORDER_TYPE_BUY, entryPrice, stopLoss);
   if(volume <= 0.0 || !HasSufficientMargin(ORDER_TYPE_BUY, volume, entryPrice)) return(false);

   ResetLastError();
   bool sent = g_trade.Buy(volume, _Symbol, 0.0, stopLoss, takeProfit, "STO9 B");
   if(!sent || !IsTradeResultSuccessful())
     {
      PrintFormat("[ERROR] Buy Order Failed. RetCode=%u (%s), LastErr=%d",
                  g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription(), GetLastError());
      return(false);
     }
   return(true);
  }

bool TryOpenSell(const MqlTick &tick)
  {
   double entryPrice = tick.bid;
   double stopLoss   = CalculateStopLoss(ORDER_TYPE_SELL, entryPrice);
   double takeProfit = CalculateTakeProfit(ORDER_TYPE_SELL, entryPrice);

   if(!AreTradeLevelsValid(ORDER_TYPE_SELL, entryPrice, stopLoss, takeProfit)) return(false);

   double volume = CalculateRiskVolume(ORDER_TYPE_SELL, entryPrice, stopLoss);
   if(volume <= 0.0 || !HasSufficientMargin(ORDER_TYPE_SELL, volume, entryPrice)) return(false);

   ResetLastError();
   bool sent = g_trade.Sell(volume, _Symbol, 0.0, stopLoss, takeProfit, "STO9 S");
   if(!sent || !IsTradeResultSuccessful())
     {
      PrintFormat("[ERROR] Sell Order Failed. RetCode=%u (%s), LastErr=%d",
                  g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription(), GetLastError());
      return(false);
     }
   return(true);
  }

double CalculateStopLoss(const ENUM_ORDER_TYPE orderType, const double entryPrice)
  {
   if(InpStopLossPercent <= 0.0) return(0.0);
   double dist = entryPrice * InpStopLossPercent / 100.0;
   return NormalizeDouble((orderType == ORDER_TYPE_BUY) ? entryPrice - dist : entryPrice + dist, _Digits);
  }

double CalculateTakeProfit(const ENUM_ORDER_TYPE orderType, const double entryPrice)
  {
   if(InpTakeProfitPercent <= 0.0) return(0.0);
   double dist = entryPrice * InpTakeProfitPercent / 100.0;
   return NormalizeDouble((orderType == ORDER_TYPE_BUY) ? entryPrice + dist : entryPrice - dist, _Digits);
  }

bool AreTradeLevelsValid(const ENUM_ORDER_TYPE orderType, const double entryPrice, const double stopLoss, const double takeProfit)
  {
   int stops = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   double minDist = stops * _Point;

   if(orderType == ORDER_TYPE_BUY)
     {
      if(stopLoss > 0.0 && (stopLoss >= entryPrice || (entryPrice - stopLoss) < minDist)) return(false);
      if(takeProfit > 0.0 && (takeProfit <= entryPrice || (takeProfit - entryPrice) < minDist)) return(false);
     }
   else
     {
      if(stopLoss > 0.0 && (stopLoss <= entryPrice || (stopLoss - entryPrice) < minDist)) return(false);
      if(takeProfit > 0.0 && (takeProfit >= entryPrice || (entryPrice - takeProfit) < minDist)) return(false);
     }
   return(true);
  }

double CalculateRiskVolume(const ENUM_ORDER_TYPE orderType, const double entryPrice, const double stopLoss)
  {
   if(stopLoss <= 0.0) return NormalizeVolumeDown(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN));

   double riskAmount = (InpRiskMode == RISK_PERCENT_EQUITY)
                       ? AccountInfoDouble(ACCOUNT_EQUITY) * InpRiskPercent / 100.0
                       : InpRiskMoney;
   if(riskAmount <= 0.0) return(0.0);

   double profit = 0.0;
   if(!OrderCalcProfit(orderType, _Symbol, 1.0, entryPrice, stopLoss, profit)) return(0.0);

   double lossPerLot = MathAbs(profit);
   if(lossPerLot <= 0.0) return(0.0);

   return NormalizeVolumeDown(riskAmount / lossPerLot);
  }

double NormalizeVolumeDown(const double volume)
  {
   double minVol = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxVol = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(minVol <= 0.0 || maxVol <= 0.0 || step <= 0.0) return(0.0);

   double capped = MathMin(volume, maxVol);
   double count  = MathFloor((capped + 1e-12) / step);
   double norm   = NormalizeDouble(count * step, GetVolumeDigits(step));

   return (norm < minVol) ? 0.0 : norm;
  }

int GetVolumeDigits(const double volumeStep)
  {
   if(volumeStep >= 1.0) return(0);
   int digits = 0;
   double val = volumeStep;
   while(val < 1.0 && digits < 8) { val *= 10.0; digits++; }
   return(digits);
  }

bool HasSufficientMargin(const ENUM_ORDER_TYPE orderType, const double volume, const double entryPrice)
  {
   double margin = 0.0;
   if(!OrderCalcMargin(orderType, _Symbol, volume, entryPrice, margin)) return(false);
   return(margin <= AccountInfoDouble(ACCOUNT_MARGIN_FREE));
  }

bool CanOpenNewPosition()
  {
   bool ownPos = false;
   int total = PositionsTotal();
   for(int i = 0; i < total; i++)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) == InpMagicNumber)
        {
         ownPos = true;
         if(InpOnePositionOnly) return(false);
        }
      else
        {
         if((ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING) return(false);
        }
     }
   return (!InpOnePositionOnly || !ownPos);
  }

bool IsSpreadAcceptable(const MqlTick &tick)
  {
   if(InpMaxSpreadPoints <= 0) return(true);
   return (((tick.ask - tick.bid) / _Point) <= InpMaxSpreadPoints);
  }

void ManageOpenPositions(const MqlTick &tick)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber) continue;

      ManageSinglePosition(ticket, tick);
     }
  }

void ManageSinglePosition(const ulong ticket, const MqlTick &tick)
  {
   if(!PositionSelectByTicket(ticket)) return;

   bool isBuy = ((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
   double openPrice   = PositionGetDouble(POSITION_PRICE_OPEN);
   double currentSL   = PositionGetDouble(POSITION_SL);
   double currentTP   = PositionGetDouble(POSITION_TP);
   double marketPrice = isBuy ? tick.bid : tick.ask;

   if(openPrice <= 0.0 || marketPrice <= 0.0) return;

   double profitPercent = isBuy ? ((marketPrice - openPrice) / openPrice) * 100.0
                                : ((openPrice - marketPrice) / openPrice) * 100.0;

   // 1. Break-Even Check
   if(InpBreakEvenTriggerPercent > 0.0 && profitPercent >= InpBreakEvenTriggerPercent)
     {
      double beOffset = openPrice * InpBreakEvenExtraPercent / 100.0;
      double newSL    = NormalizeDouble(isBuy ? (openPrice + beOffset) : (openPrice - beOffset), _Digits);

      if((isBuy && (currentSL < newSL || currentSL == 0.0)) || (!isBuy && (currentSL > newSL || currentSL == 0.0)))
        {
         if(CanModifyStop(isBuy, openPrice, marketPrice, currentSL, newSL))
           {
            ResetLastError();
            if(!g_trade.PositionModify(ticket, newSL, currentTP))
              PrintFormat("[ERROR] Break-Even Modify Failed (#%I64u). RetCode=%u, Err=%d",
                          ticket, g_trade.ResultRetcode(), GetLastError());
            return;
           }
        }
     }

   // 2. Trailing Stop Check
   double candidateSL = GetClassicTrailingStop(isBuy, marketPrice, profitPercent);
   if(candidateSL <= 0.0) return;

   candidateSL = NormalizeDouble(candidateSL, _Digits);

   if(!CanModifyStop(isBuy, openPrice, marketPrice, currentSL, candidateSL)) return;

   ResetLastError();
   if(!g_trade.PositionModify(ticket, candidateSL, currentTP))
     PrintFormat("[ERROR] Trailing Stop Modify Failed (#%I64u). RetCode=%u, Err=%d",
                 ticket, g_trade.ResultRetcode(), GetLastError());
  }

double GetClassicTrailingStop(const bool isBuy, const double marketPrice, const double profitPercent)
  {
   if(InpTrailingTriggerPercent <= 0.0 || InpTrailingDistancePercent <= 0.0) return(0.0);
   if(profitPercent < InpTrailingTriggerPercent) return(0.0);

   double dist = marketPrice * InpTrailingDistancePercent / 100.0;
   return isBuy ? (marketPrice - dist) : (marketPrice + dist);
  }

bool CanModifyStop(const bool isBuy, const double openPrice, const double marketPrice, const double currentSL, const double candidateSL)
  {
   int stops  = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int freeze = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);

   double reqDist  = MathMax(stops, freeze) * _Point;
   double stepDist = openPrice * InpTrailingStepPercent / 100.0;

   if(isBuy)
     {
      if(candidateSL >= marketPrice || (marketPrice - candidateSL) < reqDist) return(false);
      if(currentSL > 0.0)
        {
         if(candidateSL <= currentSL) return(false);
         if(InpTrailingStepPercent > 0.0 && (candidateSL - currentSL) < stepDist) return(false);
        }
     }
   else
     {
      if(candidateSL <= marketPrice || (candidateSL - marketPrice) < reqDist) return(false);
      if(currentSL > 0.0)
        {
         if(candidateSL >= currentSL) return(false);
         if(InpTrailingStepPercent > 0.0 && (currentSL - candidateSL) < stepDist) return(false);
        }
     }
   return(true);
  }

bool IsTradeResultSuccessful()
  {
   uint retcode = g_trade.ResultRetcode();
   return (retcode == TRADE_RETCODE_DONE || retcode == TRADE_RETCODE_DONE_PARTIAL || retcode == TRADE_RETCODE_PLACED);
  }